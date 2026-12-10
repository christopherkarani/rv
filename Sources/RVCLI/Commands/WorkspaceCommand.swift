import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPresentation
#if os(macOS)
import Darwin
#endif

struct Workspace: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workspace",
        abstract: "Attach to the persistent workspace host.",
        subcommands: [
            WorkspaceStart.self, WorkspaceAttach.self, WorkspaceStatus.self, WorkspaceClose.self,
            WorkspaceRun.self, WorkspaceAgent.self, WorkspaceCustom.self,
            WorkspaceTUI.self, WorkspaceAbandon.self, WorkspaceLeftoversCommand.self, WorkspaceVMsCommand.self,
            WorkspaceUpload.self, WorkspaceDownload.self,
        ]
    )

    /// The help page's Flags rows. Each names options of the subcommands
    /// above; usage rows sit in each subcommand.
    static let flags = [
        HelpRow(name: "--workspace", description: "Project path; default is the current directory"),
        HelpRow(name: "--resource-profile", description: "Owner-authorized runtime resource profile ID"),
        HelpRow(name: "--hook", description: "Hook protocol host; tags never stage credentials"),
        HelpRow(name: "--expected-content-digest-sha256", description: "Lowercase SHA-256 digest for a custom Agent Definition"),
        HelpRow(name: "--microvm", description: "Run inside a network-less Linux micro-VM booted from this OCI image (macOS 26+, Apple silicon); the executable is a path inside the guest"),
        HelpRow(name: "--macvm", description: "Run inside a network-less macOS VM cloned from an image built with rv-macvm prepare (macOS 27); the executable is a path inside the guest"),
        HelpRow(name: "--cpus / --memory-mib", description: "VM size, with --microvm or --macvm"),
        HelpRow(name: "--timeout", description: "Kill the runtime's process group after N, Ns, Nm or Nh, even if the workspace host dies; capped by limits.timeoutSeconds in runtime-resources.json (Seatbelt only)"),
    ]
}

struct WorkspacePath: ParsableArguments {
    @Option(name: .long, help: "Project directory, not the home directory. Defaults to the current directory.")
    var workspace: String?
}

struct WorkspaceStart: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Start the workspace host, or attach when one is already live."
    )

    static let usage = [
        HelpRow(name: "rv workspace start [--workspace <absolute-path>]", description: "Mount or recovery can take up to 90 s (15 s when rv workspace tui reconnects); a host that publishes its endpoint always gets a further 15 s to answer. On failure says why and stops the host it launched, unless that host is still mounting or recovering: it keeps running"),
    ]

    @OptionGroup var path: WorkspacePath

    func run() throws {
        try WorkspaceCommandRun.start(path.workspace)
    }
}

struct WorkspaceAttach: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "attach",
        abstract: "Attach to the live workspace host until stdin closes."
    )

    static let usage = [
        HelpRow(name: "rv workspace attach [--workspace <absolute-path>]"),
    ]

    @OptionGroup var path: WorkspacePath

    func run() throws {
        try WorkspaceCommandRun.attach(path.workspace)
    }
}

struct WorkspaceStatus: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the live workspace host, if one exists (exits 1 when its saved endpoint is stale or the host cannot be used: refused by peer trust, not answering, disconnected, busy, or another protocol)."
    )

    static let usage = [
        HelpRow(name: "rv workspace status [--workspace <absolute-path>]"),
    ]

    @OptionGroup var path: WorkspacePath

    func run() throws {
        try WorkspaceCommandRun.status(path.workspace)
    }
}

struct WorkspaceLeftoversCommand: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "leftovers",
        abstract: "List workspaces left behind by a dead host, across all projects."
    )

    static let usage = [
        HelpRow(name: "rv workspace leftovers", description: "List workspaces a dead host left behind, across all projects"),
    ]

    func run() throws {
        try WorkspaceCommandRun.leftovers()
    }
}

struct WorkspaceRun: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Launch a contained runtime on a host-owned terminal and attach until it exits."
    )

    static let usage = [
        HelpRow(name: "rv workspace run [--workspace <absolute-path>] [--rows N] [--columns N] [--resource-profile <id>] [--hook <tag>] [--microvm <image> | --macvm <name>] [--cpus N] [--memory-mib M] [--timeout <duration>] -- <absolute-executable> [args...]"),
    ]

    @OptionGroup var path: WorkspacePath

    @Option(name: .long, help: "Initial terminal rows. Defaults to the current terminal, or 24.")
    var rows: Int?

    @Option(name: .long, help: "Initial terminal columns. Defaults to the current terminal, or 80.")
    var columns: Int?

    @Option(name: .long, help: "Owner-authorized runtime resource profile ID. No profile is selected by executable name.")
    var resourceProfile: String?

    @Option(name: .long, help: "Hook protocol host (e.g. opencode). Tags that name no host select nothing; tags never stage credentials.")
    var hook: String?

    @Option(name: .long, help: "Run inside a network-less Linux micro-VM from this OCI image (e.g. alpine:3.20). The executable is a path inside the image.")
    var microvm: String?

    @Option(name: .long, help: "Run inside a network-less macOS VM cloned from this image (built once with rv-macvm prepare --image NAME). The executable is a path inside the guest.")
    var macvm: String?

    @Option(name: .long, help: "VM virtual CPUs (with --microvm or --macvm).")
    var cpus: Int?

    @Option(name: .long, help: "VM memory in MiB (with --microvm or --macvm).")
    var memoryMib: Int?

    @Option(name: .long, help: "Kill the runtime's whole process group after this long (N, Ns, Nm or Nh). Never longer than limits.timeoutSeconds in runtime-resources.json.")
    var timeout: String?

    @Argument(parsing: .captureForPassthrough, help: "Absolute executable and arguments.")
    var command: [String] = []

    func run() throws {
        let argv = command.first == "--" ? Array(command.dropFirst()) : command
        let microVM = try WorkspaceMicroVM.options(image: microvm, macOSImage: macvm, cpus: cpus, memoryMiB: memoryMib)
        #if os(macOS)
        let policyLimits = microVM == nil ? WorkspaceRunTimeout.ownerPolicyLimits() : nil
        #else
        let policyLimits: RuntimeProcessLimits? = nil
        #endif
        let timeoutSeconds = try WorkspaceRunTimeout.resolve(
            timeout, microVM: microVM != nil,
            policy: { policyLimits }
        )
        try WorkspaceCommandRun.run(
            path.workspace, rows: rows, columns: columns, command: argv,
            resourceProfileID: resourceProfile, hook: hook,
            microVM: microVM, timeoutSeconds: timeoutSeconds
        )
    }
}

struct WorkspaceAgent: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Launch a trusted operator-configured Agent Definition on the workspace host (not yet available)."
    )

    static let usage = [
        HelpRow(name: "rv workspace agent [--workspace <absolute-path>] [--rows N] [--columns N] <definition-id> -- [args...]", description: "Launch a trusted operator-configured Agent Definition (not yet available)"),
    ]

    @OptionGroup var path: WorkspacePath

    @Option(name: .long, help: "Initial terminal rows.")
    var rows: Int?

    @Option(name: .long, help: "Initial terminal columns.")
    var columns: Int?

    @Argument(help: "Agent Definition ID from the operator's configuration.")
    var definitionID: String

    @Argument(parsing: .captureForPassthrough, help: "Arguments passed to the configured executable.")
    var arguments: [String] = []

    func run() throws {
        let argv = arguments.first == "--" ? Array(arguments.dropFirst()) : arguments
        try WorkspaceCommandRun.runAgent(
            path.workspace, definitionID: definitionID, arguments: argv,
            rows: rows, columns: columns
        )
    }
}

struct WorkspaceCustom: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "custom",
        abstract: "Launch a custom executable with an ad-hoc Agent Definition (not yet available)."
    )

    static let usage = [
        HelpRow(name: "rv workspace custom [--workspace <absolute-path>] [--rows N] [--columns N] --expected-content-digest-sha256 <digest> -- <absolute-executable> [args...]", description: "Launch an ad-hoc definition (not yet available); executable image verification is deferred"),
    ]

    @OptionGroup var path: WorkspacePath

    @Option(name: .long, help: "Expected SHA-256 digest for the ad-hoc definition; launch does not verify the executable image.")
    var expectedContentDigestSHA256: String

    @Option(name: .long, help: "Initial terminal rows.")
    var rows: Int?

    @Option(name: .long, help: "Initial terminal columns.")
    var columns: Int?

    @Argument(parsing: .captureForPassthrough, help: "Absolute custom executable and arguments.")
    var command: [String] = []

    func run() throws {
        let argv = command.first == "--" ? Array(command.dropFirst()) : command
        try WorkspaceCommandRun.runCustom(
            path.workspace, command: argv, expectedContentDigestSHA256: expectedContentDigestSHA256,
            rows: rows, columns: columns
        )
    }
}

struct WorkspaceClose: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "close",
        abstract: "Close the live workspace through its host; stops the host rv launched when connecting is refused by peer trust or reports a stale endpoint that still names that host."
    )

    static let usage = [
        HelpRow(name: "rv workspace close [--workspace <absolute-path>]", description: "If connecting is refused by peer trust or reports a stale endpoint, and the endpoint names the host rv launched for this project, stops that host (only while its pid still runs rv's rv-workspace-host as your own session leader); a busy, disconnected or older-protocol host is left running; the volume and saved changes are kept"),
    ]

    @OptionGroup var path: WorkspacePath

    func run() throws {
        try WorkspaceCommandRun.close(path.workspace)
    }
}

struct WorkspaceAbandon: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "abandon",
        abstract: "Abandon a blocked workspace, discarding its unpublished volume and restoring the saved tree (asks for owner authentication)."
    )

    static let usage = [
        HelpRow(name: "rv workspace abandon [--workspace <absolute-path>]", description: "Discard a blocked workspace's unpublished volume and restore the saved tree (asks for owner authentication)"),
    ]

    @OptionGroup var path: WorkspacePath

    func run() async throws {
        try await WorkspaceCommandRun.abandon(path.workspace)
    }
}

enum WorkspaceCommandRun {
    /// Mirror of the `rv opencode` warning for `rv workspace run`: without a
    /// profile the host stages no credentials. Warn instead of failing so
    /// keyless runs (local models, `--help`) keep working. The remedy names
    /// the flag, the file that defines the IDs, and `rv init`, which writes one.
    static let missingProfileWarning =
        "rv workspace run: no --resource-profile selected; provider credentials are unstaged and agent auth will fail. Pass --resource-profile <id> to stage them (profile IDs are defined in ~/.config/rv/runtime-resources.json). Run `rv init` in the project to generate one.\n"

    /// Failed connect after `WorkspaceHosts.ensure` (`start`, `run`, and the
    /// workspace shell's first connect). Ensure may already have published
    /// or restored, so this text does not claim the workspace was untouched.
    static let hostNotReachableText =
        "workspace host is not reachable; run 'rv workspace status' to check its state, or 'rv doctor' if it stays unreachable"

    /// Failed connect from `attach` or `close`. Those commands use an
    /// endpoint inspect already reported as live and do not call ensure, so
    /// a failed connect leaves the volume and saved tree as they were.
    static let hostNotReachablePreservedText =
        "workspace host is not reachable: the workspace was left untouched (volume and saved changes are preserved); run 'rv workspace status' to check its state, or 'rv doctor' if it stays unreachable"

    /// Inventory or shell connect failed after the TUI session was already
    /// connected. The host was reached; this is not a host-unreachable error.
    static let workspaceSessionFailedText =
        "workspace session failed after the host was reached; run 'rv workspace status' to check its state"

    /// Shared by `workspace status` when connect fails, the inspect dump's
    /// stale endpoint (failed file validation, no connect), and client
    /// `.staleEndpoint`. The check itself does not change the volume or
    /// saved tree. A connect failure here is not always "no answer".
    static let staleEndpointText =
        "stale endpoint: the saved endpoint could not be used; this check did not change the volume or saved tree — run 'rv workspace status' to re-check, or 'rv doctor' if it persists"

    /// `rv workspace status`, `close`, and `attach` all print this block.
    /// The project path is a field: ESC and line separators stay inside it.
    static func statusLines(workspace: String, host: String, phase: String, project: String, attached: Int) -> String {
        """
        workspace \(workspace)
        host \(host)
        phase \(phase)
        project \(DisplayedText.field(project))
        attached \(attached)
        """
    }

    /// The first field of an `rv workspace leftovers` row.
    static func leftoverProjectLine(project: String, attachment: String, detail: String) -> String {
        [DisplayedText.field(project), attachment, detail].joined(separator: "  ")
    }

    /// `rv workspace leftovers` example `rm` of an unattached image file.
    /// The path is a field: ESC and line separators stay inside it.
    static func leftoverDetachedImageLine(_ path: String) -> String {
        "  rm \(DisplayedText.field(path))"
    }

    /// A stranded mount in the same report. The mount point is the project
    /// path. The device is the kernel name beside it.
    static func leftoverMountLine(mountPoint: String, device: String) -> String {
        "  \(DisplayedText.field(mountPoint))  \(device)"
    }

    static func start(_ raw: String?) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let project = try requireProject(raw)
        let before = WorkspaceHosts.inspect(project: project)
        let endpoint = try requireEndpoint(WorkspaceHosts.ensure(project: project, executable: try hostBinary()))
        guard let client = connected(endpoint) else {
            throw ValidationError(hostNotReachableText)
        }
        let described = client.describe()
        _ = client.detach()
        switch before {
        case .live:
            emit("workspace already running")
        default:
            emit("started")
        }
        switch described {
        case .success(let description):
            emit(lines(description))
        case .failure:
            emit("workspace \(endpoint.workspace.uuidString)")
            emit("host \(endpoint.host.rawValue.uuidString)")
        }
        #endif
    }

    static func attach(_ raw: String?) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let project = try requireProject(raw)
        guard case .live(let endpoint) = WorkspaceHosts.inspect(project: project) else {
            throw ValidationError(text(WorkspaceHosts.inspect(project: project)))
        }
        guard let client = connected(endpoint) else {
            throw ValidationError(hostNotReachablePreservedText)
        }
        let described = client.describe()
        switch described {
        case .success(let description):
            emit("attached")
            emit(lines(description))
        case .failure:
            emit("attached")
            emit("workspace \(endpoint.workspace.uuidString)")
        }
        waitForStandardInput()
        _ = client.detach()
        emit("detached")
        #endif
    }

    static func status(_ raw: String?) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let project = try requireProject(raw)
        let report = statusReport(WorkspaceHosts.inspect(project: project)) { endpoint in
            switch WorkspaceClient.connect(endpoint) {
            case .failure(let failure):
                return .connectFailed(failure)
            case .success(let client):
                let described = client.describe()
                _ = client.detach()
                return .described(described)
            }
        }
        emit(report.text)
        if report.exitCode != 0 {
            throw ExitCode(report.exitCode)
        }
        #endif
    }

    /// `rv workspace status` exit code when the saved endpoint is stale or
    /// its host does not answer. Like `rv doctor`, a check that found a
    /// problem exits 1; every state that needs no host answer exits 0.
    static let statusUnreachableExitCode: Int32 = 1

    #if os(macOS)
    /// What status learned from a live endpoint.
    enum StatusProbe {
        /// The connect itself failed.
        case connectFailed(WorkspaceClientFailure)
        /// Connected; the describe result.
        case described(Result<WorkspaceDescription, WorkspaceClientFailure>)
    }

    /// Status for a host that refuses this rv (or is refused by it).
    static let statusRefusedText =
        "refused (peer trust): the workspace host and this rv do not hold the peer-trust roles each other requires; run 'rv doctor' to see which role the manifest does not grant"

    /// Status for a host that accepted the socket but did not answer.
    static let statusNotAnsweringText =
        "not answering: the workspace host did not answer in time; it may be busy, mounting or recovering — run 'rv workspace status' to re-check, or 'rv doctor' if it persists"

    /// Status for a live host that speaks another workspace protocol. It may
    /// still own runtimes, so nothing here stops it.
    static let statusIncompatibleText =
        "incompatible protocol: the live workspace host speaks a different workspace protocol than this rv and was left running; run 'rv doctor' to compare the installed builds"

    /// Status for a host that dropped the connection before answering.
    static let statusDisconnectedText =
        "disconnected: the workspace host closed the connection before answering; run 'rv workspace status' to re-check, or 'rv doctor' if it persists"

    /// Status for a host whose client queue is full.
    static let statusBusyText =
        "busy: the workspace host's client queue is full; run 'rv workspace status' again shortly"

    /// What status prints and exits with. `describe` connects to a live
    /// endpoint and describes it.
    static func statusReport(
        _ attachment: WorkspaceAttachment,
        describe: (WorkspaceEndpoint) -> StatusProbe
    ) -> (text: String, exitCode: Int32) {
        switch attachment {
        case .staleEndpoint:
            return (staleEndpointText, statusUnreachableExitCode)
        case .live(let endpoint):
            switch describe(endpoint) {
            case .connectFailed(.unauthorizedClient):
                return (statusRefusedText, statusUnreachableExitCode)
            case .connectFailed(.timedOut):
                return (statusNotAnsweringText, statusUnreachableExitCode)
            case .connectFailed(.incompatibleProtocol):
                return (statusIncompatibleText, statusUnreachableExitCode)
            case .connectFailed(.disconnected):
                return (statusDisconnectedText, statusUnreachableExitCode)
            case .connectFailed(.queueOverloaded):
                return (statusBusyText, statusUnreachableExitCode)
            case .connectFailed:
                return (staleEndpointText, statusUnreachableExitCode)
            case .described(.success(let description)):
                return (lines(description), 0)
            case .described(.failure):
                return (text(attachment), 0)
            }
        default:
            return (text(attachment), 0)
        }
    }
    #endif

    static func leftovers() throws {
        #if !os(macOS)
        throw ValidationError("contained workspace host is unavailable")
        #else
        let found = WorkspaceHosts.leftovers()
        emit(leftoverReport(sessions: found, disk: WorkspaceHosts.diskLeftovers()))
        #endif
    }

    #if os(macOS)
    static func leftoverReport(sessions: [WorkspaceLeftover], disk: WorkspaceDiskLeftovers) -> String {
        var lines: [String] = []
        if sessions.isEmpty {
            lines.append("no unfinished workspace sessions")
        } else {
            lines.append("unfinished workspace sessions: \(sessions.count)")
            lines += sessions.map { "  " + leftoverLine($0) }
            lines.append("  start the project to recover it, or `rv workspace abandon --workspace <path>` when blocked")
        }
        if disk.attachedKnown == false {
            lines.append("attached workspace images: unknown (hdiutil info failed)")
        } else {
            let mounted = disk.stranded.filter { $0.mountPoint != nil }
            let unmounted = disk.stranded.count - mounted.count
            if disk.stranded.isEmpty {
                lines.append("no stranded workspace images (\(disk.attachedCount) attached, all owned by live hosts)")
            } else {
                lines.append(
                    "stranded workspace images: \(disk.stranded.count) of \(disk.attachedCount) attached"
                        + " (\(mounted.count) mounted, \(unmounted) attached without a mount)"
                )
                let retainedPaths = Set(disk.retained.map(\.imagePath))
                let retainedMounted = mounted.filter { retainedPaths.contains($0.imagePath) }
                let detachableMounted = mounted.filter { retainedPaths.contains($0.imagePath) == false }
                lines += retainedMounted.prefix(20).map { image in
                    leftoverMountLine(mountPoint: image.mountPoint ?? "-", device: image.device ?? "-")
                }
                if retainedMounted.count > 20 {
                    lines.append("  … \(retainedMounted.count - 20) more mounted")
                }
                lines += detachableMounted.prefix(20).map { image in
                    leftoverMountLine(mountPoint: image.mountPoint ?? "-", device: image.device ?? "-")
                }
                if detachableMounted.count > 20 {
                    lines.append("  … \(detachableMounted.count - 20) more mounted")
                }
                let detachable = disk.stranded.filter { retainedPaths.contains($0.imagePath) == false }
                if detachable.isEmpty == false {
                    if disk.retained.isEmpty {
                        lines.append("  copy out anything you need, then `hdiutil detach <device>` for each")
                    } else {
                        let targets = detachable.prefix(20).map { image in
                            "`hdiutil detach \(image.device ?? image.imagePath)`"
                        }
                        lines.append(
                            "  copy out anything you need, then " + targets.joined(separator: " ")
                        )
                    }
                }
            }
        }
        if disk.detachedImageFiles.isEmpty == false {
            lines.append("unattached workspace image files: \(disk.detachedImageFiles.count) in the temporary directory")
            lines.append("  nothing has them attached; delete them while no workspace is starting, e.g.")
            lines.append(leftoverDetachedImageLine(disk.detachedImageFiles.first ?? ""))
        }
        return lines.joined(separator: "\n")
    }
    #endif

    #if os(macOS)
    static func leftoverLine(_ leftover: WorkspaceLeftover) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return leftoverProjectLine(
            project: leftover.project,
            attachment: text(leftover.attachment),
            detail: "last \(leftover.lastEvent) at \(formatter.string(from: leftover.recordedAt))"
        )
    }
    #endif

    static func close(_ raw: String?) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let project = try requireProject(raw)
        guard case .live(let endpoint) = WorkspaceHosts.inspect(project: project) else {
            throw ValidationError(text(WorkspaceHosts.inspect(project: project)))
        }
        let client: WorkspaceClient
        switch WorkspaceClient.connect(endpoint) {
        case .success(let connected):
            client = connected
        case .failure(let failure):
            guard closeMayStopHost(after: failure), let host = WorkspaceHostExecutable.currentSibling() else {
                throw ValidationError(hostNotReachablePreservedText)
            }
            let stop = WorkspaceHostLaunchRecord.stopUnanswered(
                canonicalPath: endpoint.canonicalPath, endpointPID: endpoint.hostPID, installedHost: host
            )
            throw ValidationError(closeUnreachableText(stop))
        }
        switch client.closeWorkspace() {
        case .success(let description):
            emit("closed")
            emit(lines(description))
        case .failure(let error):
            throw ValidationError(text(error))
        }
        #endif
    }

    #if os(macOS)
    /// Connect failures that prove nobody can use the host, so close may
    /// stop it: refused by peer trust, or a stale endpoint. Everything else
    /// (busy, disconnected, an older protocol) may be a host with live
    /// runtimes, so it is left running.
    static func closeMayStopHost(after failure: WorkspaceClientFailure) -> Bool {
        switch failure {
        case .unauthorizedClient, .staleEndpoint:
            true
        default:
            false
        }
    }

    /// Close could not reach the host; what it did about the process.
    static func closeUnreachableText(_ stop: WorkspaceHostStop) -> String {
        let next = "run 'rv workspace leftovers' to see what it left, 'rv workspace start' to recover the workspace, "
            + "or 'rv doctor' if the host keeps failing"
        switch stop {
        case .noRecord:
            return hostNotReachablePreservedText
        case .leftAlone(let why):
            return hostNotReachablePreservedText + " (nothing was stopped: \(why))"
        case .stopped(let pid):
            return "workspace host is not reachable, so close stopped the workspace host rv launched for this project "
                + "(pid \(pid)): the volume and saved changes are preserved; " + next
        case .notRunning:
            return "workspace host is not reachable and the host rv launched for this project has already exited: "
                + "the volume and saved changes are preserved; " + next
        case .stillRunning(let pid):
            return "workspace host is not reachable; rv signalled the host it launched for this project (pid \(pid)) "
                + "but it is still running: the volume and saved changes are preserved; run 'rv doctor'"
        }
    }
    #endif

    static func abandon(_ raw: String?) async throws {
        try await OwnerConfirmation.require(
            "abandon the blocked workspace for \(raw ?? CLIProcess.workspacePath()), restoring the saved tree; its unpublished changes leave the project and are kept only in a detached disk image")
        try abandonBlockedWorkspace(raw)
    }

    /// Abandon, run after the owner gate approved it.
    static func abandonBlockedWorkspace(_ raw: String?) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let project = try requireProject(raw)
        switch WorkspaceHosts.abandon(project: project) {
        case .abandoned(let report):
            emit(lines(report))
        case .refused(let refusal):
            throw ValidationError(text(refusal))
        case .failed(let reason):
            throw ValidationError(abandonFailedText(reason))
        }
        #endif
    }

    static func run(
        _ raw: String?, rows: Int?, columns: Int?, command: [String],
        resourceProfileID: String? = nil, hook: String? = nil,
        microVM: MicroVMLaunchOptions? = nil, timeoutSeconds: UInt64? = nil
    ) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        guard let executable = command.first, executable.hasPrefix("/"), executable.contains("\0") == false else {
            throw ValidationError("executable must be an absolute path")
        }
        let arguments = Array(command.dropFirst())
        guard arguments.contains(where: { $0.contains("\0") }) == false else {
            throw ValidationError("executable must be an absolute path")
        }
        if let hook, AgentTagValidator.isValid(hook) == false {
            throw ValidationError("hook must be an agent tag of 1-32 letters, digits, '-', '.', or '_'")
        }
        let project = try requireProject(raw)
        if resourceProfileID == nil {
            FileHandle.standardError.write(Data(missingProfileWarning.utf8))
        }
        if let microVM {
            try WorkspaceMicroVM.ensurePrepared(microVM, project: project)
        }
        try runInteractive(
            project: project,
            executable: executable,
            arguments: arguments,
            hook: hook.flatMap(HookHost.init(rawValue:)),
            rows: rows,
            columns: columns,
            resourceProfileID: resourceProfileID,
            microVM: microVM,
            timeoutSeconds: timeoutSeconds
        )
        #endif
    }

    static func runAgent(
        _ raw: String?, definitionID: String, arguments: [String], rows: Int?, columns: Int?
    ) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        guard AgentDefinitionID(validating: definitionID) != nil else {
            throw ValidationError("invalid Agent Definition ID")
        }
        guard arguments.contains(where: { $0.contains("\0") }) == false else {
            throw ValidationError("arguments must not contain NUL bytes")
        }
        try runInteractiveSelection(
            project: requireProject(raw), selection: .named(definitionID: definitionID),
            arguments: arguments, rows: rows, columns: columns
        )
        #endif
    }

    static func runCustom(
        _ raw: String?, command: [String], expectedContentDigestSHA256: String,
        rows: Int?, columns: Int?
    ) throws {
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        guard let executable = command.first, executable.hasPrefix("/"),
            executable.contains("\0") == false,
            expectedContentDigestSHA256.utf8.count == 64,
            expectedContentDigestSHA256.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            })
        else {
            throw ValidationError("custom launch requires an absolute executable and lowercase SHA-256 digest")
        }
        guard command.dropFirst().contains(where: { $0.contains("\0") }) == false else {
            throw ValidationError("arguments must not contain NUL bytes")
        }
        try runInteractiveSelection(
            project: requireProject(raw),
            selection: .custom(executable: executable, digest: expectedContentDigestSHA256),
            arguments: Array(command.dropFirst()), rows: rows, columns: columns
        )
        #endif
    }

    private enum InteractiveSelection {
        case legacy(executable: String, hook: HookHost?)
        case named(definitionID: String)
        case custom(executable: String, digest: String)
    }

    /// One interactive launch path for every agent frontend. `workspace run`
    /// and the `rv opencode` compatibility command both arrive here, so PTY
    /// ownership, the terminal bridge, resize, and exit propagation cannot
    /// drift between entrypoints.
    static func runInteractive(
        project: String,
        executable: String,
        arguments: [String],
        hook: HookHost?,
        rows: Int?,
        columns: Int?,
        resourceProfileID: String? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        timeoutSeconds: UInt64? = nil,
        onLaunched: () -> Void = {}
    ) throws {
        try runInteractiveSelection(
            project: project,
            selection: .legacy(executable: executable, hook: hook),
            arguments: arguments, rows: rows, columns: columns, resourceProfileID: resourceProfileID,
            microVM: microVM, timeoutSeconds: timeoutSeconds, onLaunched: onLaunched
        )
    }

    private static func runInteractiveSelection(
        project: String,
        selection: InteractiveSelection,
        arguments: [String],
        rows: Int?,
        columns: Int?,
        resourceProfileID: String? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        timeoutSeconds: UInt64? = nil,
        onLaunched: () -> Void = {}
    ) throws {
        // Identity launch requires a scoped operator permit, which the
        // ceremony cannot issue yet. Fail before spawning or contacting a
        // host so the reserved ops never reach the wire from here.
        switch selection {
        case .named, .custom:
            throw ValidationError("identity launches are not yet available: they require a scoped operator permit, which cannot be issued yet; use 'rv workspace run -- <absolute-executable> [args...]' for a contained launch")
        case .legacy:
            break
        }
        #if !os(macOS)
        throw ValidationError(ContainedRuntimeRefusal.message)
        #else
        let endpoint = try requireEndpoint(
            WorkspaceHosts.ensure(project: project, executable: try hostBinary())
        )
        guard let client = connected(endpoint) else {
            throw ValidationError(hostNotReachableText)
        }
        let window = LocalTerminalWindow.current(fd: STDOUT_FILENO)
        let rows = rows ?? window?.rows ?? TerminalStreamLimits.defaultRows
        let columns = columns ?? window?.columns ?? TerminalStreamLimits.defaultColumns
        guard TerminalStreamLimits.accepts(rows: rows, columns: columns) else {
            throw ValidationError("terminal size is out of range")
        }
        let outcome: WorkspaceTerminalOutcome
        do {
            // A pipe or /dev/null EOFs immediately; only a terminal EOF
            // (Ctrl-D) means the user wants out.
            outcome = try WorkspaceTerminalSession.run(
                client: client,
                launch: { client in
                    switch selection {
                    case .legacy(let executable, let hook):
                        // `onLaunched` runs before the session copies any
                        // runtime output, so its line lands above the agent's.
                        let launched = client.launchRuntime(
                            executable: executable, arguments: arguments, hookHost: hook,
                            terminalRows: rows, terminalColumns: columns,
                            resourceProfileID: resourceProfileID,
                            microVM: microVM,
                            timeoutSeconds: timeoutSeconds
                        )
                        if case .success = launched { onLaunched() }
                        return launched
                    case .named(let definitionID):
                        return client.launchAgentRuntime(
                            definitionID: definitionID, arguments: arguments,
                            terminalRows: rows, terminalColumns: columns
                        )
                    case .custom(let executable, let digest):
                        return client.launchCustomRuntime(
                            executable: executable, arguments: arguments, expectedContentDigestSHA256: digest,
                            terminalRows: rows, terminalColumns: columns
                        )
                    }
                },
                rows: rows,
                columns: columns,
                abandonOnInputEnd: isatty(STDIN_FILENO) == 1
            )
        } catch {
            throw ValidationError(text(error, resourceProfileID: resourceProfileID))
        }
        if case .exited(let status, let timedOutAfter) = outcome {
            let reported = WorkspaceRunTimeout.outcome(status: status, timedOutAfter: timedOutAfter)
            if let message = reported.message {
                FileHandle.standardError.write(Data(message.utf8))
            }
            throw ExitCode(reported.code)
        }
        #endif
    }

    #if os(macOS)
    static func requireProject(
        _ raw: String?,
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let shellDirectory = environment["PWD"].flatMap { candidate -> String? in
            guard candidate.hasPrefix("/"), candidate.isEmpty == false, candidate.contains("\0") == false else {
                return nil
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), isDirectory.boolValue else {
                return nil
            }
            return candidate
        }
        let baseDirectory = shellDirectory ?? currentDirectory
        let value = raw ?? baseDirectory
        guard value.isEmpty == false, value.contains("\0") == false else {
            throw ValidationError("workspace path is unusable")
        }
        if value.hasPrefix("/") { return value }
        return URL(fileURLWithPath: baseDirectory, isDirectory: true).appendingPathComponent(value).path
    }

    private static func hostBinary() throws -> URL {
        guard let url = WorkspaceHostExecutable.currentSibling() else {
            throw ValidationError("workspace host executable is missing")
        }
        return url
    }

    private static func requireEndpoint(
        _ result: Result<WorkspaceEndpoint, WorkspaceHostFailure>
    ) throws -> WorkspaceEndpoint {
        switch result {
        case .success(let endpoint):
            return endpoint
        case .failure(let error):
            throw ValidationError(ensureFailureText(error))
        }
    }

    /// `WorkspaceHosts.ensure` failure text, with the live trust reason for
    /// a refused host.
    static func ensureFailureText(_ error: WorkspaceHostFailure) -> String {
        let reason = error == .control(.unauthorizedClient) ? currentHostTrustReason() : nil
        return ensureFailureText(error, hostTrustReason: reason)
    }

    /// Why the installed workspace host beside this rv fails its
    /// peer-trust check; nil when it passes or there is none.
    static func currentHostTrustReason() -> String? {
        WorkspaceHostExecutable.currentSibling().flatMap { host in
            hostTrustReason(source: ProtectedPeerTrustConfiguration.hookTrustSource(), hostPath: host.path)
        }
    }

    /// `ensure` stops the host it spawned on a refusal, silence after
    /// publishing, or the overall timeout; only a host still mounting or
    /// recovering at that timeout keeps running (`.stillStarting`).
    static func ensureFailureText(_ error: WorkspaceHostFailure, hostTrustReason: String?) -> String {
        let after = "any host this start launched was stopped; run 'rv doctor', "
            + "and 'rv workspace leftovers' for anything it left"
        switch error {
        case .control(.unauthorizedClient):
            let why = hostTrustReason
                ?? "the host and this rv do not hold the peer-trust roles each other requires"
            return "the workspace host was refused: \(why); " + after
        case .notAnswering:
            return "the workspace host did not answer within \(Int(WorkspaceHosts.readinessTimeout)) s; " + after
        case .timedOutAndStopped:
            return "workspace host did not become ready in time; the host this start launched was stopped; "
                + "run 'rv doctor', and 'rv workspace leftovers' for anything it left"
        case .timedOut:
            return "workspace host did not become ready in time; run 'rv workspace status' to check it, "
                + "or 'rv doctor' if it persists"
        case .stillStarting:
            return "the workspace host this start launched is still mounting or recovering; it keeps running "
                + "in the background — run 'rv workspace status' to see when it is ready, then "
                + "'rv workspace start' again to attach"
        default:
            return text(error)
        }
    }

    /// Why a workspace host would be refused, judged statically on the
    /// installed host binary. Nil when it holds the role (then the host
    /// refused this rv instead).
    static func hostTrustReason(
        source: ProtectedPeerTrustConfiguration.HookTrustSource,
        hostPath: String
    ) -> String? {
        let manifest = DoctorInstallChecks.trustManifestPath
        switch source {
        case .siblingPin:
            return "no peer-trust manifest is installed at \(manifest), and only it can grant the workspace host role"
        case .invalid:
            return "the peer-trust manifest at \(manifest) is present but rejected"
        case .manifest:
            guard let verdict = source.evaluateRole(.workspaceHost, atPath: hostPath) else {
                return "the peer-trust manifest at \(manifest) grants no workspaceHost role"
            }
            return verdict.satisfied ? nil : verdict.reason
        }
    }

    private static func connected(_ endpoint: WorkspaceEndpoint) -> WorkspaceClient? {
        switch WorkspaceClient.connect(endpoint) {
        case .success(let client):
            return client
        case .failure:
            return nil
        }
    }

    static func lines(_ description: WorkspaceDescription) -> String {
        statusLines(
            workspace: description.workspace.uuidString,
            host: description.host.rawValue.uuidString,
            phase: description.phase.rawValue,
            project: description.project,
            attached: description.attached
        )
    }

    private static func lines(_ report: WorkspaceAbandonReport) -> String {
        var emitted = [
            "abandoned \(report.workspace.uuidString)",
            "restored \(report.originalPath)",
        ]
        if report.volumePresent {
            emitted.append("volume discarded")
        } else {
            emitted.append("volume missing")
        }
        emitted.append("discarded \(report.discardedCount)")
        for relative in report.discarded {
            emitted.append("discarded-path \(relative)")
        }
        emitted.append("retained \(report.retainedCount)")
        for relative in report.retained {
            emitted.append("retained-path \(relative)")
        }
        if report.uncomparedCount > 0 {
            emitted.append("uncompared \(report.uncomparedCount)")
        }
        // Build folders the box made: no copy held them, so they went
        // with the volume.
        if report.buildOutput.isEmpty == false {
            emitted.append("build-output \(report.buildOutput.count)")
            for relative in report.buildOutput {
                emitted.append("build-output-path \(relative)")
            }
        }
        if report.truncated {
            emitted.append("truncated")
        }
        if let image = report.retainedImage {
            emitted.append(contentsOf: retainedImageLines(image))
        }
        return emitted.joined(separator: "\n")
    }

    /// Where the unpublished volume's image was kept and how to get files
    /// out of it. Shared by close and abandon.
    static func retainedImageLines(_ retainedImage: String) -> [String] {
        let image = DisplayedText.field(retainedImage)
        return [
            "the agent's work is kept in a disk image that is not mounted: \(image)",
            "recover: hdiutil attach -readonly -nobrowse \(image), copy out what you need, then hdiutil detach the device it prints",
            "remove: rm \(image)",
        ]
    }

    /// `.failed` from `abandonLocked` can land after `recoveryBegan`, child
    /// teardown, unmount, restore, or owned-file cleanup. Those steps are
    /// idempotent, so the next action is status, then retry. "Nothing was
    /// changed" is reserved for `.refused`.
    static func abandonFailedText(_ reason: WorkspaceRecoveryBlock.Reason?) -> String {
        let head = reason.map { "abandon stopped: \($0.rawValue)" } ?? "abandon failed"
        return head + ": abandon stopped before it finished; the workspace may already be mid-abandon"
            + " (journal recoveryBegan, child teardown, unmount, restore, or owned-file cleanup);"
            + " run 'rv workspace status', then retry 'rv workspace abandon' (steps are idempotent)"
    }

    /// Abandon is legal only for `publicationConflict` and `missingVolume`
    /// (`WorkspaceRecovery.abandonPhaseRefusal`). Every other block refuses.
    static func blockedRecoveryText(_ reason: WorkspaceRecoveryBlock.Reason) -> String {
        switch reason {
        case .publicationConflict:
            return "recovery blocked: publicationConflict: run 'rv workspace status' for state,"
                + " or 'rv workspace abandon' to restore the saved tree and keep the volume as a detached disk image"
        case .missingVolume:
            return "recovery blocked: missingVolume: the volume is already absent (for example after a logout or reboot) and the saved tree is untouched;"
                + " its disk image can still hold unpublished work: run 'rv workspace abandon' to restore the saved tree and keep that image"
                + " (it prints the image path and the hdiutil command to copy files out), or 'rv workspace status' for state"
        case .tornLog, .corrupt, .ambiguousOwnership, .ambiguousSavedTree, .unprovenProcess, .unrelatedMount:
            return "recovery blocked: \(reason.rawValue): abandon will refuse;"
                + " run 'rv workspace status' and 'rv doctor' for state"
        }
    }

    static func text(_ attachment: WorkspaceAttachment) -> String {
        switch attachment {
        case .absent:
            "no workspace: no workspace host is running for this project; run 'rv workspace start' to create one"
        case .live(let endpoint):
            "workspace \(endpoint.workspace.uuidString)"
        case .starting:
            "workspace host is starting: the host is not ready yet; wait, then run 'rv workspace status'"
        case .orphaned(let id):
            "orphaned \(id.uuidString): the workspace host exited without closing; run 'rv workspace status', then 'rv workspace start' to reclaim it"
        case .recovering(let id):
            "recovering \(id.uuidString): workspace recovery is in progress; wait, then run 'rv workspace status'"
        case .blocked(let block):
            blockedRecoveryText(block.reason)
        case .staleEndpoint:
            staleEndpointText
        case .unsupported:
            "contained workspace host is unavailable on this platform; run 'rv doctor' to check the installation"
        }
    }

    static func text(_ refusal: WorkspaceAbandonRefusal) -> String {
        switch refusal {
        case .live:
            "workspace is live; close it instead: nothing was changed — run 'rv workspace close'; retry 'rv workspace abandon' only for publicationConflict or missingVolume"
        case .notBlocked:
            "workspace is not blocked: nothing was changed and no abandon is needed; run 'rv workspace status' to see its state, or 'rv workspace start' to use it"
        case .configurationUnavailable:
            "workspace host configuration is unavailable: nothing was changed and the workspace state could not be checked; run 'rv doctor' to inspect the installation"
        case .unsafeReason(let reason):
            "abandon refused: \(reason.rawValue): nothing was changed; this block cannot be cleared by abandoning — run 'rv workspace status' and 'rv doctor' for state"
        case .unprovenOwner:
            "abandon refused: workspace ownership is unproven: nothing was changed; run 'rv workspace status' and 'rv doctor'; do not delete workspace files by hand"
        }
    }

    static func text(_ error: WorkspaceHostFailure) -> String {
        switch error {
        case .unsupported:
            ContainedRuntimeRefusal.message
        case .projectUnusable:
            "workspace path is unusable"
        case .homeDirectory:
            "home directory cannot be a workspace root; pass --workspace <project directory>"
        case .hostBinaryMissing:
            "workspace host executable is missing"
        case .spawnFailed:
            "workspace host failed to start"
        case .recoveryBlocked(let block):
            blockedRecoveryText(block.reason)
        case .endpointUnavailable:
            "workspace host endpoint is unavailable"
        case .timedOut:
            "workspace host did not become ready"
        case .notAnswering:
            "the workspace host did not answer"
        case .stillStarting:
            "the workspace host is still mounting or recovering"
        case .timedOutAndStopped:
            "workspace host did not become ready and was stopped"
        case .hostExited:
            "workspace host failed"
        case .control(let failure):
            text(failure)
        }
    }

    /// `workspace run` session failure text. Only a launch failure echoes
    /// the requested profile.
    static func text(_ failure: WorkspaceTerminalSessionFailure, resourceProfileID: String?) -> String {
        switch failure {
        case .launch(let error): text(error, resourceProfileID: resourceProfileID)
        case .noTerminal: "runtime has no terminal"
        case .client(let error): text(error)
        case .fellBehind: "terminal client fell behind"
        case .outputClosed: "terminal output closed"
        }
    }

    /// Launch-failure text with the requested profile echoed. The id appears
    /// only when the request carried one; other failures are unchanged.
    static func text(_ error: WorkspaceClientFailure, resourceProfileID: String?) -> String {
        if error == .resourceProfileUnavailable, let resourceProfileID {
            return "runtime resource profile '\(resourceProfileID)' is unavailable for this project"
        }
        if case .resourceStagingFailed(let detail) = error, let resourceProfileID {
            return "runtime resource profile '\(resourceProfileID)' staging failed: \(detail) is unusable"
        }
        return text(error)
    }

    static func text(_ error: WorkspaceClientFailure) -> String {
        switch error {
        case .disconnected: "workspace host disconnected"
        case .malformed: "workspace host rejected the request"
        case .queueOverloaded: "workspace host client queue is overloaded"
        case .requestTooLarge:
            "command exceeds the workspace control limit (\(WorkspaceControlLimits.maxArguments) arguments, \(WorkspaceControlLimits.maxArgumentBytes) bytes each, \(WorkspaceControlLimits.maxBodyBytes) bytes total)"
        case .timedOut: "workspace host timed out"
        case .incompatibleProtocol: "incompatible workspace protocol; close the workspace and retry (rv workspace close)"
        case .unauthorizedClient: "unauthorized workspace client"
        case .workspaceClosing: "workspace is closing"
        case .workspaceClosed: "workspace is closed"
        case .runtimeNotFound: "runtime not found"
        case .invalidRequest: "invalid workspace request"
        case .invalidRequestBecause(let why): "invalid workspace request: \(why)"
        case .requiresOperatorPermit: "operator permits not yet available"
        case .resourceProfileUnavailable: "runtime resource profile is unavailable"
        case .resourceStagingFailed(let detail): "runtime resource staging failed: \(detail) is unusable"
        case .recoveryRequired: "workspace recovery is required: run 'rv workspace status' for state; run 'rv workspace abandon' only when that status is publicationConflict or missingVolume"
        case .childTeardownFailed: "runtime teardown failed"
        case .runtimeLimit: "workspace runtime limit reached"
        case .publishRejected(let image, let reason): publishRejectedText(retainedImage: image, reason: reason)
        case .staleEndpoint: staleEndpointText
        case .terminalUnavailable: "runtime has no terminal"
        case .terminalBusy: "terminal input is owned by another client"
        case .terminalLimit: "terminal subscriber limit reached"
        case .terminalPrefixCommitted: "terminal input was partially written"
        }
    }

    /// Close did not publish (for example an escaping `.venv/bin/python3`
    /// symlink, or a `.git/index` that a host shell replaced). `reason` is
    /// the host's summary, saying whether the project directory is
    /// unchanged; empty from an older host. The agent's volume is kept as a
    /// disk image whenever `retainedImage` is set.
    static func publishRejectedText(retainedImage: String, reason: String = "") -> String {
        let why = reason.isEmpty
            ? "nothing was published and the project directory is unchanged"
            : DisplayedText.field(reason)
        guard retainedImage.isEmpty == false else {
            return "workspace close refused: \(why)"
        }
        return (["workspace close refused: \(why)"] + retainedImageLines(retainedImage)).joined(separator: "\n")
    }

    private static func emit(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    private static func waitForStandardInput() {
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EINTR { continue }
                return
            }
        }
    }
    #endif
}
