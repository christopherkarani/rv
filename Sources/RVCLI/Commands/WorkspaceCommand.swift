import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPresentation
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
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
        try WorkspaceCommandRun.requireOpen(.workspaceRun)
        let argv = command.first == "--" ? Array(command.dropFirst()) : command
        let microVM = try WorkspaceMicroVM.options(image: microvm, macOSImage: macvm, cpus: cpus, memoryMiB: memoryMib)
        let policyLimits = microVM == nil ? WorkspaceRunTimeout.ownerPolicyLimits() : nil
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
        "No --resource-profile selected; provider credentials are unstaged and agent auth will fail. Pass --resource-profile <id> to stage them (profile IDs are defined in ~/.config/rv/runtime-resources.json). Run `rv init` in the project to generate one.\n"

    /// Failed connect after `WorkspaceHosts.ensure` (`start`, `run`, and the
    /// workspace shell's first connect). Ensure may already have published
    /// or restored, so this text does not claim the workspace was untouched.
    static let hostNotReachableText =
        "workspace host is not reachable; run 'rv workspace status' to check its state, or 'rv doctor' if it stays unreachable"

    /// Failed connect from `attach` or `close`. Those commands use an
    /// endpoint inspect already reported as live and do not call ensure, so
    /// a failed connect leaves the volume and saved tree as they were.
    static let hostNotReachablePreservedText =
        "workspace host is not reachable: the workspace was left untouched (\(WorkspaceKeeping.here.untouched)); run 'rv workspace status' to check its state, or 'rv doctor' if it stays unreachable"

    /// Inventory or shell connect failed after the TUI session was already
    /// connected. The host was reached; this is not a host-unreachable error.
    static let workspaceSessionFailedText =
        "workspace session failed after the host was reached; run 'rv workspace status' to check its state"

    /// Shared by `workspace status` when connect fails, the inspect dump's
    /// stale endpoint (failed file validation, no connect), and client
    /// `.staleEndpoint`. The check itself does not change the volume or
    /// saved tree. A connect failure here is not always "no answer".
    static let staleEndpointText =
        "stale endpoint: the saved endpoint could not be used; this check \(WorkspaceKeeping.here.unchanged) — run 'rv workspace status' to re-check, or 'rv doctor' if it persists"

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

    /// Linux gets `rv workspace` and `rv box` one part at a time
    /// (`LinuxBoxSupport`). A Mac has all of it.
    static func requireOpen(_ feature: LinuxBoxFeature) throws {
        #if !os(macOS)
        guard LinuxBoxSupport.isOpen(feature) else { throw ValidationError(ContainedRuntimeRefusal.message) }
        #endif
    }

    static func start(_ raw: String?) throws {
        try requireOpen(.workspaceRun)
        let project = try requireProject(raw)
        let before = WorkspaceHosts.inspect(project: project)
        let endpoint = try requireEndpoint(
            WorkspaceHosts.ensure(project: project, executable: try hostBinary()), project: project)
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
    }

    static func attach(_ raw: String?) throws {
        try requireOpen(.workspaceRun)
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
    }

    /// `rv workspace status` exit code when the saved endpoint is stale or
    /// its host does not answer. Like `rv doctor`, a check that found a
    /// problem exits 1; every state that needs no host answer exits 0.
    static let statusUnreachableExitCode: Int32 = 1

    /// What status learned from a live endpoint.
    enum StatusProbe {
        /// The connect itself failed.
        case connectFailed(WorkspaceClientFailure)
        /// Connected; the describe result.
        case described(Result<WorkspaceDescription, WorkspaceClientFailure>)
    }

    /// Status for a host that refuses this rv (or is refused by it).
    static let statusRefusedText = WorkspaceKeeping.here.statusRefused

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
    /// endpoint and describes it; `staleHostPID` is asked only for a
    /// refused host (`WorkspaceHostStaleBuild.stalePID`).
    static func statusReport(
        _ attachment: WorkspaceAttachment,
        describe: (WorkspaceEndpoint) -> StatusProbe,
        staleHostPID: (WorkspaceEndpoint) -> Int32? = { _ in nil }
    ) -> (text: String, exitCode: Int32) {
        switch attachment {
        case .staleEndpoint:
            return (staleEndpointText, statusUnreachableExitCode)
        case .live(let endpoint):
            switch describe(endpoint) {
            case .connectFailed(.unauthorizedClient), .described(.failure(.unauthorizedClient)):
                if let pid = staleHostPID(endpoint) {
                    return (statusStaleHostText(pid: pid, .here), statusUnreachableExitCode)
                }
                return (statusRefusedText, statusUnreachableExitCode)
            case .connectFailed(.timedOut), .described(.failure(.timedOut)):
                return (statusNotAnsweringText, statusUnreachableExitCode)
            case .connectFailed(.incompatibleProtocol), .described(.failure(.incompatibleProtocol)):
                return (statusIncompatibleText, statusUnreachableExitCode)
            case .connectFailed(.disconnected), .described(.failure(.disconnected)):
                return (statusDisconnectedText, statusUnreachableExitCode)
            case .connectFailed(.queueOverloaded), .described(.failure(.queueOverloaded)):
                return (statusBusyText, statusUnreachableExitCode)
            case .connectFailed:
                return (staleEndpointText, statusUnreachableExitCode)
            case .described(.success(let description)):
                return (lines(description), 0)
            case .described(.failure(let error)):
                return (text(error), statusUnreachableExitCode)
            }
        default:
            return (text(attachment), 0)
        }
    }

    static func leftovers() throws {
        try requireOpen(.workspaceRun)
        #if os(macOS)
        emit(leftoverReport(sessions: WorkspaceHosts.leftovers(), disk: WorkspaceHosts.diskLeftovers()))
        #else
        emit(leftoverReport(sessions: WorkspaceHosts.leftovers(), copies: unlandedCopies()))
        #endif
    }

    static func sessionLines(_ sessions: [WorkspaceLeftover], next: String) -> [String] {
        guard sessions.isEmpty == false else { return ["no unfinished workspace sessions"] }
        return ["unfinished workspace sessions: \(sessions.count)"]
            + sessions.map { "  " + leftoverLine($0) } + ["  " + next]
    }

    #if os(macOS)
    static func leftoverReport(sessions: [WorkspaceLeftover], disk: WorkspaceDiskLeftovers) -> String {
        var lines = sessionLines(
            sessions,
            next: "start the project to recover it, or `rv workspace abandon --workspace <path>` when blocked")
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

    static func leftoverLine(_ leftover: WorkspaceLeftover) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return leftoverProjectLine(
            project: leftover.project,
            attachment: text(leftover.attachment),
            detail: "last \(leftover.lastEvent) at \(formatter.string(from: leftover.recordedAt))"
        )
    }

    static func close(_ raw: String?) throws {
        try requireOpen(.workspaceRun)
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
            throw ValidationError(closeUnreachableText(stop, .here))
        }
        let began = ContinuousClock.now
        switch client.closeWorkspace() {
        case .success:
            let palette = BoxInk.palette(isTerminal: isatty(STDOUT_FILENO) == 1, environment: CLIProcess.environment())
            emit(closedLine(
                project: project, home: BoxRun.passwdHome().flatMap { BoxRun.canonical($0.rawValue) },
                seconds: BoxRun.seconds(since: began), ink: Ink(palette)))
            WorkspaceMicroVM.bringSeatsHome(project: project)
        case .failure(let error):
            throw ValidationError(text(error))
        }
    }

    /// `✓ Closed ~/app's box [0.3s]`: one line, never the host's ids.
    static func closedLine(project: String, home: String?, seconds: Double, ink: Ink) -> String {
        ink.doneLine("Closed \(DisplayedText.field(BoxPlan.displayPath(project, home: home)))'s box", seconds: seconds)
    }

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
    static func closeUnreachableText(_ stop: WorkspaceHostStop, _ keeping: WorkspaceKeeping = .volume) -> String {
        let next = keeping.afterStop
        switch stop {
        case .noRecord:
            return hostNotReachablePreservedText
        case .leftAlone(let why):
            return hostNotReachablePreservedText + " (nothing was stopped: \(why))"
        case .stopped(let pid):
            return "workspace host is not reachable, so close stopped the workspace host rv launched for this project "
                + "(pid \(pid)): " + next
        case .notRunning:
            return "workspace host is not reachable and the host rv launched for this project has already exited: "
                + next
        case .stillRunning(let pid):
            return "workspace host is not reachable; rv signalled the host it launched for this project (pid \(pid)) "
                + "but it is still running: \(keeping.untouched); run 'rv doctor'"
        }
    }

    static func abandon(_ raw: String?) async throws {
        let folder = raw ?? CLIProcess.workspacePath()
        let ask = WorkspaceKeeping.here.abandonQuestion(folder: folder)
        try await OwnerConfirmation.require(ask.reason, sheet: ask.sheet)
        try abandonBlockedWorkspace(raw)
    }

    /// Abandon, run after the owner gate approved it.
    static func abandonBlockedWorkspace(_ raw: String?) throws {
        try requireOpen(.workspaceRun)
        let project = try requireProject(raw)
        switch WorkspaceHosts.abandon(project: project) {
        case .abandoned(let report):
            emit(lines(report, .here))
        case .refused(let refusal):
            throw ValidationError(text(refusal))
        case .failed(let reason):
            throw ValidationError(abandonFailedText(reason, .here))
        }
    }

    static func run(
        _ raw: String?, rows: Int?, columns: Int?, command: [String],
        resourceProfileID: String? = nil, hook: String? = nil,
        microVM: MicroVMLaunchOptions? = nil, timeoutSeconds: UInt64? = nil
    ) throws {
        try requireOpen(.workspaceRun)
        guard let executable = command.first, executable.hasPrefix("/"),
            command.contains(where: { $0.contains("\0") }) == false
        else { throw ValidationError("executable must be an absolute path") }
        let arguments = Array(command.dropFirst())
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
            timeoutSeconds: timeoutSeconds, onStartNote: WorkspaceMicroVM.notes(of: microVM)
        )
    }

    static func runAgent(
        _ raw: String?, definitionID: String, arguments: [String], rows: Int?, columns: Int?
    ) throws {
        try requireOpen(.workspaceRun)
        guard AgentDefinitionID(validating: definitionID) != nil else {
            throw ValidationError("invalid Agent Definition ID")
        }
        guard arguments.contains(where: { $0.contains("\0") }) == false else {
            throw ValidationError("arguments must not contain NUL bytes")
        }
        var unfiltered: ClaudeResumeHint?
        try runInteractiveSelection(
            project: requireProject(raw), selection: .named(definitionID: definitionID),
            arguments: arguments, rows: rows, columns: columns, resumeHint: &unfiltered
        )
    }

    static func runCustom(
        _ raw: String?, command: [String], expectedContentDigestSHA256: String,
        rows: Int?, columns: Int?
    ) throws {
        try requireOpen(.workspaceRun)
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
        var unfiltered: ClaudeResumeHint?
        try runInteractiveSelection(
            project: requireProject(raw),
            selection: .custom(executable: executable, digest: expectedContentDigestSHA256),
            arguments: Array(command.dropFirst()), rows: rows, columns: columns, resumeHint: &unfiltered
        )
    }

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

    static func hostBinary() throws -> URL {
        guard let url = WorkspaceHostExecutable.currentSibling() else {
            throw ValidationError("workspace host executable is missing")
        }
        return url
    }

    static func requireEndpoint(
        _ result: Result<WorkspaceEndpoint, WorkspaceHostFailure>, project: String
    ) throws -> WorkspaceEndpoint {
        switch result {
        case .success(let endpoint):
            return endpoint
        case .failure(let error):
            if WorkspaceKeeping.here == .copy, error == .control(.unauthorizedClient), let pid = staleHostPID(project: project) {
                throw ValidationError(statusStaleHostText(pid: pid, .copy))
            }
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
        #if os(macOS)
        WorkspaceHostExecutable.currentSibling().flatMap { host in
            hostTrustReason(source: ProtectedPeerTrustConfiguration.hookTrustSource(), hostPath: host.path)
        }
        #else
        // No manifest: rv compares the files themselves (`LinuxPeerIdentity`).
        WorkspaceKeeping.copyHostRefused
        #endif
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

    #if os(macOS)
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
    #endif

    static func connected(_ endpoint: WorkspaceEndpoint) -> WorkspaceClient? {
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

    static func text(_ attachment: WorkspaceAttachment) -> String {
        switch attachment {
        case .absent:
            "no workspace: no workspace host is running for this project; run 'rv workspace start' to create one"
        case .live(let endpoint):
            "workspace \(endpoint.workspace.uuidString)"
        case .starting:
            "workspace host is starting: the host is not ready yet; wait, then run 'rv workspace status'"
        case .orphaned(let id):
            "orphaned \(id.uuidString): the workspace host exited without closing; \(WorkspaceKeeping.here.afterDeath)"
        case .recovering(let id):
            "recovering \(id.uuidString): workspace recovery is in progress; wait, then run 'rv workspace status'"
        case .blocked(let block):
            blockedRecoveryText(block.reason, .here)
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
            blockedRecoveryText(block.reason, .here)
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
        case .strandedMount(let image):
            #if os(macOS)
            strandedMountText(StrandedProjectMount(image: image, restoresOnStart: false))
            #else
            "an rv image is mounted over this project: \(DisplayedText.field(image.imagePath))"
            #endif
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
        return (["workspace close refused: \(why)"] + retainedImageLines(retainedImage, .here)).joined(separator: "\n")
    }

    static func emit(_ text: String) {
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
}
