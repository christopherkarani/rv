import ArgumentParser

struct FormatFlags: ParsableArguments {
    @Flag(name: .customLong("json"), help: "Robot JSON on stdout.")
    var json = false

    @Flag(name: .customLong("robot"), help: "Robot JSON on stdout.")
    var robot = false

    @Flag(name: .customLong("plain"), help: "Plain human output without color, even when piped.")
    var plain = false

    @Flag(name: .customLong("no-color"), help: "Human output without color, even when piped.")
    var noColor = false
}

struct Test: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "test",
        abstract: "Evaluate a command."
    )

    @Flag(name: .customLong("explain"), help: "Print explain steps.")
    var explain = false

    @OptionGroup
    var format: FormatFlags

    @Argument(parsing: .captureForPassthrough, help: "Command to evaluate.")
    var commandParts: [String] = []

    func run() async throws {
        // `rv test '<command>' --json`: rv's own flags after a quoted command.
        let trailing = try TrailingFlags.split(commandParts, verb: "test", extra: "--explain")
        try await CommandInvocation.emit(
            kind: explain || trailing.extra ? .testExplain : .test,
            commandParts: trailing.command,
            format: trailing.applied(to: format)
        )
    }
}
