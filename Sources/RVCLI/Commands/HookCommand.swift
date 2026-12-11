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
        client.missNotes = HookMissNotes.live
        let outcome = await run(stdin: stdin, client: client)
        try CommandContext.emit(
            stdout: outcome.stdout,
            stderr: outcome.stderr,
            exitCode: outcome.exitCode
        )
    }

    func run(stdin: String, client: ServiceClient) async -> (stdout: String, stderr: String, exitCode: Int32) {
        let wire = await client.hookEvaluate(host: host, stdin: stdin)
        return (wire.stdout, wire.stderr, wire.exitCode)
    }
}
