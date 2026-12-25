import ArgumentParser

/// `rv wait <code>`: retired with the plain stop (18 Dec). rv stops print
/// no codes and nothing waits on a person's answer, so it prints one line
/// and exits 1. Hidden from help.
struct Wait: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "rv doesn't use codes. Run the command yourself, in your terminal.",
        shouldDisplay: false
    )

    @Argument(help: "A code from an older rv's stop.")
    var code: String?

    @Option(name: .long, help: .hidden)
    var timeout: Int?

    func run() async throws {
        try CommandContext.fail(NoCodes.line + "\n", exitCode: 1)
    }
}
