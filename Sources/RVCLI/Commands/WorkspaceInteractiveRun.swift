import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The one interactive launch path, apart from the rest of `rv workspace`.
extension WorkspaceCommandRun {
    /// Whether a start whose launch failed closes the box it opened (the
    /// caller asks only then). Stopped or unanswered: always, so it can't
    /// start later with nobody at it. Refused (a key that could not be
    /// staged, a profile, a limit): only while no agent runs there, so a
    /// box another start joined meanwhile stays; a box nobody ever worked
    /// in has nothing to land, and must not stay up (2026-12-20). An
    /// unreadable runtime list counts as someone there.
    static func closesAfterFailedLaunch(
        timedOut: Bool, interrupted: Bool, othersRunning: () -> Bool
    ) -> Bool {
        if interrupted || timedOut { return true }
        return othersRunning() == false
    }

    enum InteractiveSelection {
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
        onStartNote: ((String) -> Void)? = nil,
        onLaunched: () -> Void = {}
    ) throws {
        defer { if microVM != nil { WorkspaceMicroVM.bringSeatsHome(project: project) } }
        var unfiltered: ClaudeResumeHint?
        let began = Date()
        do {
            try runInteractive(
                project: project, executable: executable, arguments: arguments, hook: hook, rows: rows,
                columns: columns, resourceProfileID: resourceProfileID, microVM: microVM,
                timeoutSeconds: timeoutSeconds, resumeHint: &unfiltered,
                // A VM has a terminal of its own, and Ctrl-C is for what runs there.
                agentGetsInterrupts: microVM != nil, onStartNote: onStartNote, onLaunched: onLaunched)
        } catch let error as ValidationError {
            guard microVM?.guest == .linux, BoxStartFailure.neverCheckedIn(error.message) else { throw error }
            throw ValidationError(WorkspaceMicroVM.neverStartedText(
                reason: MicroVMHelper.currentStateRoot().flatMap {
                    BoxStartFailureNote.read(stateRoot: $0, project: project, since: began)
                }))
        }
    }

    /// As above; a set `resumeHint` keeps Claude's own resume lines off the
    /// terminal and holds their session id, also when this throws.
    static func runInteractive(
        project: String,
        executable: String,
        arguments: [String],
        hook: HookHost?,
        rows: Int?,
        columns: Int?,
        resourceProfileID: String? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        agentCage: Bool = false,
        timeoutSeconds: UInt64? = nil,
        hostNotices: @escaping WorkspaceHosts.Report = WorkspaceHosts.standardErrorReport,
        resumeHint: inout ClaudeResumeHint?,
        agentGetsInterrupts: Bool = false,
        interrupted: () -> Bool = { false },
        closesOnInterrupt: Bool = false,
        onFirstOutput: (_ wait: (Double) -> Void) -> Void = { _ in },
        onStartNote: ((String) -> Void)? = nil,
        readyAtAgentStart: Bool = false,
        onLaunched: () -> Void = {}
    ) throws {
        try runInteractiveSelection(
            project: project,
            selection: .legacy(executable: executable, hook: hook),
            arguments: arguments, rows: rows, columns: columns, resourceProfileID: resourceProfileID,
            microVM: microVM, agentCage: agentCage, timeoutSeconds: timeoutSeconds, hostNotices: hostNotices, resumeHint: &resumeHint,
            agentGetsInterrupts: agentGetsInterrupts, interrupted: interrupted, closesOnInterrupt: closesOnInterrupt,
            onFirstOutput: onFirstOutput, onStartNote: onStartNote, readyAtAgentStart: readyAtAgentStart,
            onLaunched: onLaunched
        )
    }

    static func runInteractiveSelection(
        project: String,
        selection: InteractiveSelection,
        arguments: [String],
        rows: Int?,
        columns: Int?,
        resourceProfileID: String? = nil,
        microVM: MicroVMLaunchOptions? = nil,
        agentCage: Bool = false,
        timeoutSeconds: UInt64? = nil,
        hostNotices: @escaping WorkspaceHosts.Report = WorkspaceHosts.standardErrorReport,
        resumeHint: inout ClaudeResumeHint?,
        agentGetsInterrupts: Bool = false,
        interrupted: () -> Bool = { false },
        closesOnInterrupt: Bool = false,
        onFirstOutput: (_ wait: (Double) -> Void) -> Void = { _ in },
        onStartNote: ((String) -> Void)? = nil,
        readyAtAgentStart: Bool = false,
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
        try requireOpen(.workspaceRun)
        let endpoint = try requireEndpoint(
            WorkspaceHosts.ensure(project: project, executable: try hostBinary(), report: hostNotices), project: project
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
        let atTerminal = isatty(STDIN_FILENO) == 1
        let asksPorts = BoxPage.asks(microVM, atTerminal: atTerminal && isatty(STDOUT_FILENO) == 1)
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
                            microVM: asksPorts ? microVM?.askingPorts() : microVM,
                            agentCage: agentCage,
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
                abandonOnInputEnd: atTerminal,
                // An agent's own Ctrl-C (Claude, Pi and Codex use it) goes
                // to the agent. Raising SIGINT here instead killed rv and
                // left the box running with nobody attached.
                rawMode: agentGetsInterrupts
                    ? { LocalTerminalRestorer.engage($0, signals: false) }
                    : { LocalTerminalRestorer.engage($0) },
                resumeHint: &resumeHint,
                interrupted: interrupted,
                closesOnInterrupt: closesOnInterrupt,
                onFirstOutput: onFirstOutput,
                onStartNote: onStartNote.flatMap { WorkspaceMicroVM.notes(of: microVM, to: $0) },
                readyAtAgentStart: readyAtAgentStart,
                onBoxPage: asksPorts ? { BoxPage.open(port: $0) } : nil
            )
        } catch {
            // A launch the person stopped, or one the host never answered,
            // must not start later with nobody at it (the host can be held
            // up by a Keychain window); one the host refused left a box
            // nobody works in. A box this start opened is closed again,
            // over a fresh connection.
            if case .launch(let failure)? = (error as Any) as? WorkspaceTerminalSessionFailure,
                let fresh = closesOnInterrupt ? connected(endpoint) : nil,
                closesAfterFailedLaunch(
                    timedOut: failure == .timedOut, interrupted: interrupted(),
                    othersRunning: { (try? fresh.listRuntimes().get())?.contains(where: \.running) ?? true })
            {
                _ = fresh.closeWorkspace()
            }
            if interrupted() { throw ExitCode(130) }
            throw ValidationError(text(error, resourceProfileID: resourceProfileID))
        }
        if case .exited(let status, let timedOutAfter) = outcome {
            let reported = WorkspaceRunTimeout.outcome(status: status, timedOutAfter: timedOutAfter)
            if let message = reported.message {
                FileHandle.standardError.write(Data(message.utf8))
            }
            throw ExitCode(reported.code)
        }
    }
}
