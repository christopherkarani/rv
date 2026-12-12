import ArgumentParser
import Foundation
import RVDomain
import RVService

extension HookHost: ExpressibleByArgument {}

struct Hook: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hook",
        abstract: "Evaluate a host shell hook on stdin."
    )

    @Option(name: .customLong("host"), help: "Host codec.")
    var host: HookHost = .grok

    func run() async throws {
        let stdin = CLIProcess.standardInputText()
        var client = ServiceClient(home: CLIProcess.home())
        client.missNotes = Self.missNotes()
        let outcome = await run(stdin: stdin, client: client)
        try CommandContext.emit(
            stdout: outcome.stdout,
            stderr: outcome.stderr,
            exitCode: outcome.exitCode
        )
    }

    /// The live writer uses the passwd home, as the C hook does. An
    /// in-process run (tests) writes under its own home instead, never the
    /// real ~/.config/rv.
    static func missNotes() -> @Sendable (HookMissNote) -> Void {
        guard CLIProcess.context != nil else { return HookMissNotes.live }
        guard let home = CLIProcess.home() else { return { _ in } }
        let directory = URL(fileURLWithPath: OwnedPaths(home: home).configDirectory, isDirectory: true)
        return { note in HookMissNotes.append(note, configDirectory: directory, now: note.at) }
    }

    func run(stdin: String, client: ServiceClient) async -> (stdout: String, stderr: String, exitCode: Int32) {
        let wire = await client.hookEvaluate(host: host, stdin: stdin)
        return (wire.stdout, wire.stderr, wire.exitCode)
    }
}
