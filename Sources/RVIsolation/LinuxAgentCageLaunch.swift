#if os(Linux)
import Foundation
import Glibc

/// Starts an agent in the agent cage (`LinuxAgentCage`) through
/// `rv-isolation-exec`, and waits for it. The helper applies Landlock and
/// the socket filter in the agent's process before `exec`, and stays
/// outside as its connector; if it cannot, it exits 125 without running
/// the agent, so an agent that runs is an agent that is caged.
///
/// This is the launch alone. Sessions, the peer check and permits are the
/// Linux workspace host's (piece 8.1), which is not built yet.
public enum LinuxAgentCageLaunch {
    public enum Failure: Error, Equatable, Sendable {
        case refused(LinuxAgentCage.Refusal)
        /// The agent home or its scratch could not be made.
        case homeUnavailable(String)
        /// The helper could not be started.
        case helperFailed
        /// Exit 125: the helper did not establish the cage; the agent did
        /// not run. Its stderr says why.
        case notEstablished
        /// Exit 126: caged, then `exec` failed.
        case execFailed
    }

    public struct Command: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String]
        public var workingDirectory: String

        public init(executable: String, arguments: [String], environment: [String: String], workingDirectory: String) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.workingDirectory = workingDirectory
        }
    }

    /// Runs `command` caged and returns its exit status (128 + signal
    /// when a signal ended it). `stdio` defaults to rv's own.
    public static func run(
        _ cage: LinuxAgentCage,
        command: Command,
        helper: String,
        protecting protected: Set<String>,
        proxyURL: String,
        standardInput: FileHandle? = nil,
        standardOutput: FileHandle? = nil,
        standardError: FileHandle? = nil
    ) -> Result<Int32, Failure> {
        if let refusal = cage.validate(protecting: protected) { return .failure(.refused(refusal)) }
        let environment: [String: String]
        switch cage.environment(base: command.environment, proxyURL: proxyURL) {
        case .failure(let refusal): return .failure(.refused(refusal))
        case .success(let built): environment = built
        }
        for directory in [cage.agentHome, cage.temporaryDirectory] {
            guard mkdir(directory, 0o700) == 0 || errno == EEXIST else {
                return .failure(.homeUnavailable(directory))
            }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = cage.arguments(
            executable: command.executable, argv: [command.executable] + command.arguments)
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: command.workingDirectory)
        if let standardInput { process.standardInput = standardInput }
        if let standardOutput { process.standardOutput = standardOutput }
        if let standardError { process.standardError = standardError }
        do {
            try process.run()
        } catch {
            return .failure(.helperFailed)
        }
        process.waitUntilExit()
        let status = process.terminationStatus
        if process.terminationReason == .uncaughtSignal { return .success(128 + status) }
        switch status {
        case IsolationBackends.isolationExecCouldNotEstablishExit: return .failure(.notEstablished)
        case IsolationBackends.isolationExecExecFailedExit: return .failure(.execFailed)
        default: return .success(status)
        }
    }
}
#endif
