import ArgumentParser
import Foundation
import RVDomain

enum OpenCodeRun {
    /// Compatibility frontend: this command owns no workspace and no
    /// runtime. It resolves the agent executable, attaches to the
    /// persistent workspace host for the project, and streams one
    /// host-owned terminal until the runtime exits.
    static let isolationNotice =
        "OpenCode runs on the persistent workspace host. Writes stay in the workspace. Reads include that workspace and the system locations needed to start programs. Public HTTPS goes through the RV proxy; direct public and LAN connections are denied. Signals to processes outside the sandbox are denied. On Linux this launch is refused until the kernel backend enforces those limits. Limits: \(AcceptedRuntimeLimits.line)\n"

    /// No profile is implicit: without one the host stages no credentials
    /// and provider auth fails inside the cage. Warn instead of failing so
    /// keyless runs (local models, `--help`) keep working.
    static let missingProfileWarning =
        "No --resource-profile selected; provider credentials are unstaged and agent auth will fail. Pass --resource-profile <id> to stage them (profile IDs are defined in ~/.config/rv/runtime-resources.json). Run `rv init` in the project to generate one.\n"

    static func resolveExecutable(
        _ explicit: String?,
        environment: [String: String]
    ) -> Result<String, OpenCodeLaunchError> {
        if let explicit {
            guard explicit.hasPrefix("/"), explicit.contains("\0") == false else {
                return .failure(.executableMustBeAbsolute)
            }
            return usableExecutable(explicit).map(Result.success) ?? .failure(.executableUnavailable)
        }
        for entry in (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":") {
            guard entry.hasPrefix("/"), entry.contains("\0") == false else { continue }
            let candidate = URL(fileURLWithPath: String(entry), isDirectory: true)
                .appendingPathComponent("opencode").path
            if let path = usableExecutable(candidate) { return .success(path) }
        }
        return .failure(.executableUnavailable)
    }

    /// `rv opencode` is a front door like `rv claude`: it starts in a box
    /// whatever `rv box default` says (that setting only decides whether
    /// the launches below ask before their changes land). Only an explicit `--executable` or `--workspace`
    /// keeps the old workspace launch as typed (B11-B13).
    static func startsBoxed(executable: String?, workspace: String?, home: HomePath?) -> Bool {
        executable == nil && workspace == nil
    }

    /// The launch without a box runs a program of this machine under the
    /// Mac's cage. A box on Linux is a VM that has OpenCode in it.
    static let boxOnlyRefusal = BoxRefusal(
        why: "--executable and --workspace start OpenCode without a box, which rv does only on a Mac.",
        fix: "rv opencode in the project's folder")

    private static func usableExecutable(_ path: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
            isDirectory.boolValue == false,
            FileManager.default.isExecutableFile(atPath: path)
        else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}

struct OpenCode: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "opencode",
        abstract: "Run OpenCode in a box for this project, on the model API keys rv holds."
    )

    @Option(help: "Absolute OpenCode executable; otherwise search absolute PATH directories.")
    var executable: String?

    @Option(help: "Project path; default is the current directory.")
    var workspace: String?

    @Option(name: .long, help: "Owner-authorized runtime resource profile ID. No profile is selected by executable name.")
    var resourceProfile: String?

    @Argument(parsing: .captureForPassthrough, help: "Arguments passed unchanged to OpenCode.")
    var agentArguments: [String] = []

    func run() async throws {
        guard Task.isCancelled == false else { throw ExitCode(130) }
        // Refuse before the macOS cage notice or the executable lookup: on
        // Linux neither applies, and a missing opencode is not the reason.
        guard BoxRun.isOpen(.agents) else { throw ValidationError(ContainedRuntimeRefusal.message) }
        if OpenCodeRun.startsBoxed(executable: executable, workspace: workspace, home: CLIProcess.home()) {
            // The agent front door, like `rv claude`. The wall choice, the
            // keys rv holds as stand-ins, rv's plugin in the box and the
            // review on the way home are the box's. `--` stays for
            // `BoxAgentFlags`.
            do {
                try await BoxAgentFrontDoor.run(agent: "opencode", arguments: agentArguments, profile: resourceProfile)
            } catch let error as ValidationError {
                guard error.message.isEmpty == false else { throw ExitCode.failure }
                let refusal = BoxStartFailure.refusal(error.message)
                BoxRun.writeRefusal(refusal)
                throw ExitCode(refusal.exitCode)
            }
            return
        }
        #if !os(macOS)
        try BoxRun.refuse(OpenCodeRun.boxOnlyRefusal)
        #else
        let arguments = agentArguments.first == "--" ? Array(agentArguments.dropFirst()) : agentArguments
        FileHandle.standardError.write(Data(OpenCodeRun.isolationNotice.utf8))
        let project = workspace ?? CLIProcess.workspacePath()
        let command: OpenCodePreparedCommand
        switch OpenCodeRun.prepare(
            executable: executable,
            arguments: arguments,
            workspace: project,
            environment: CLIProcess.environment()
        ) {
        case .success(let prepared):
            command = prepared
        case .failure(let error):
            throw ValidationError(error.message)
        }
        if resourceProfile == nil {
            FileHandle.standardError.write(Data(OpenCodeRun.missingProfileWarning.utf8))
        }
        let root = try WorkspaceCommandRun.requireProject(
            workspace,
            currentDirectory: FileManager.default.currentDirectoryPath,
            environment: CLIProcess.environment()
        )
        do {
            try WorkspaceCommandRun.runInteractive(
                project: root,
                executable: command.executable,
                arguments: command.arguments,
                hook: .opencode,
                rows: nil,
                columns: nil,
                resourceProfileID: resourceProfile
            )
        } catch let exit as ExitCode {
            // Boxed by default with flags typed: the walls are the same,
            // and rv asks before anything comes home. Without a yes it
            // stays in the box (`BoxLandingHold`).
            if BoxDefaultSetting.isOn(home: CLIProcess.home()), CLIProcess.stdinIsTTY(), CLIProcess.stdoutIsTTY() {
                do { try BoxDoneRun.run(agent: "opencode", project: root) } catch {}
            }
            throw exit
        }
        #endif
    }
}
