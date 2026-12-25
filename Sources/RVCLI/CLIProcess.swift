#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVTheme

/// Redirect target for command stdout/stderr. Installed on
/// `CLIProcess.Context` so command output goes to these closures instead of
/// the process file descriptors. Reached through the task-local context, so
/// child tasks inherit it; `Task.detached` work and direct `FileHandle`/`print`
/// writes bypass it.
struct CLIOutputSink: Sendable {
    let stdout: @Sendable (String) -> Void
    let stderr: @Sendable (String) -> Void
}

/// In-process overrides for operator HOME / TTY / env. Production reads the
/// process; tests install a `Context` so `run()` never touches live `$HOME`.
enum CLIProcess: Sendable {
    struct Context: Sendable {
        var home: HomeDirectory?
        var environment: [String: String]
        var stdinIsTTY: Bool?
        var stdoutIsTTY: Bool?
        var stdoutFileDescriptor: Int32?
        var workspacePath: String?
        var stdinText: String?
        /// Scripted device-owner outcome for `rv allow-once`. Nil fails
        /// closed (tests never reach live LocalAuthentication).
        var ownerAuthOutcome: UIAuthenticationOutcome?
        /// Told the summary and the sheet text of every owner check, which a
        /// test cannot see otherwise: nothing is shown.
        var ownerAsked: (@Sendable (_ summary: String, _ sheet: String?) -> Void)?
        /// Stand-in for `rv policy draft`'s English compiler. Nil uses the
        /// live chain, which reaches Apple Intelligence where it is enabled.
        var englishCompiler: (any EnglishCompiler)?
        /// When set, `CommandContext.writeStdout/writeStderr` send text here
        /// instead of writing to the process file descriptors.
        var output: CLIOutputSink?
        /// Seams for the daemon-down owner fallback (`rv uninstall`, loosening
        /// `rv host mode`). Nil assumes rvd reachable, so `ownerAuthOutcome`
        /// alone decides and tests never probe rvd or read a terminal.
        var daemonDownConfirmation: DaemonDownOwnerConfirmation.Seams?
        /// Stand-in for rvd's `policyStatus` answer (`rv policy status`,
        /// `--wait`). Nil in an installed context reads as rvd unavailable,
        /// so tests never reach the live daemon.
        var policyStatusSource: PolicyStatusSource?
        /// Stand-in for rvd's loosen-proposal methods (F2). Nil in an
        /// installed context answers "no transport", so tests never reach
        /// the live daemon.
        var proposalService: (any ProposalServicing)?
        /// Stand-in for rvd and the open boxes behind `rv box asks` and
        /// `rv box approve`. Nil in an installed context reaches neither.
        var boxAsks: BoxAsksRun.Seams?
        /// Stand-in for the wall clock in what rv prints ("just now").
        /// Nil reads the real time.
        var now: (@Sendable () -> Date)?
        /// Stand-in for rvd's `explain` answer to `rv protect`'s test stop.
        /// Nil in an installed context reads as rvd not answering, so
        /// tests never reach the live daemon.
        var protectProbe: (@Sendable (String) -> ProtectProbeAnswer)?

        init(
            home: HomeDirectory? = nil,
            environment: [String: String] = [:],
            stdinIsTTY: Bool? = nil,
            stdoutIsTTY: Bool? = nil,
            stdoutFileDescriptor: Int32? = nil,
            workspacePath: String? = nil,
            stdinText: String? = nil,
            ownerAuthOutcome: UIAuthenticationOutcome? = nil,
            englishCompiler: (any EnglishCompiler)? = nil,
            output: CLIOutputSink? = nil,
            includeProcessEnvironment: Bool = false
        ) {
            self.home = home
            var merged = includeProcessEnvironment
                ? ProcessInfo.processInfo.environment
                : environment
            if includeProcessEnvironment {
                for (key, value) in environment {
                    merged[key] = value
                }
            }
            if let home {
                merged["HOME"] = home.rawValue
            }
            self.environment = merged
            self.stdinIsTTY = stdinIsTTY
            self.stdoutIsTTY = stdoutIsTTY
            self.stdoutFileDescriptor = stdoutFileDescriptor
            self.workspacePath = workspacePath
            self.stdinText = stdinText
            self.ownerAuthOutcome = ownerAuthOutcome
            self.englishCompiler = englishCompiler
            self.output = output
        }
    }

    @TaskLocal static var context: Context?

    static func home() -> HomeDirectory? {
        if let context {
            if let home = context.home { return home }
            return HomeDirectory(validating: environment()["HOME"] ?? "")
        }
        return HomeDirectory.process()
    }

    static func environment() -> [String: String] {
        context?.environment ?? ProcessInfo.processInfo.environment
    }

    static func stdinIsTTY() -> Bool {
        context?.stdinIsTTY ?? (isatty(STDIN_FILENO) != 0)
    }

    static func stdoutIsTTY() -> Bool {
        context?.stdoutIsTTY ?? (isatty(STDOUT_FILENO) != 0)
    }

    /// Whether stderr is a terminal. An installed context captures stderr,
    /// so it never is one there.
    static func stderrIsTTY() -> Bool {
        context == nil && isatty(STDERR_FILENO) != 0
    }

    /// The terminal the background probe asks. Installed contexts get none,
    /// so tests never write a query to the operator's terminal.
    static func terminalQueryChannel() -> any TerminalQueryChannel {
        context == nil ? StandardTerminalChannel() : UnavailableTerminalChannel()
    }

    static func stdoutFileDescriptor() -> Int32 {
        context?.stdoutFileDescriptor ?? STDOUT_FILENO
    }

    static func workspacePath() -> String {
        context?.workspacePath ?? FileManager.default.currentDirectoryPath
    }

    static func standardInputText() -> String {
        if let context, let stdinText = context.stdinText {
            return stdinText
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
