import ArgumentParser
import Foundation
import RVDomain
import RVService
import RVHooks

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

    /// Notes go under the passwd home, as the C hook writes them, and only
    /// when HOME is that home: a run under another HOME (a test, a box
    /// probe) never writes into the real ~/.config/rv. An in-process run
    /// writes under its own home.
    static func missNotes() -> (@Sendable (HookMissNote) -> Void)? {
        if CLIProcess.context != nil {
            guard let home = CLIProcess.home() else { return nil }
            let directory = URL(fileURLWithPath: OwnedPaths(home: home).configDirectory, isDirectory: true)
            return { note in HookMissNotes.append(note, configDirectory: directory, now: note.at) }
        }
        guard let passwd = HookMissNotes.passwdConfigDirectory(),
              let home = CLIProcess.home(),
              URL(fileURLWithPath: OwnedPaths(home: home).configDirectory).standardizedFileURL.path
                == passwd.standardizedFileURL.path
        else { return nil }
        return HookMissNotes.live
    }

    func run(stdin: String, client: ServiceClient) async -> (stdout: String, stderr: String, exitCode: Int32) {
        let wire = await client.hookEvaluate(host: host, stdin: stdin)
        return (wire.stdout, wire.stderr, wire.exitCode)
    }
}
