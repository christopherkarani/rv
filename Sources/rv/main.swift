#if os(macOS) && !arch(arm64)
#error("rv v1 is Apple Silicon only")
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVCLI
import ArgumentParser

@main
enum RVEntry {
    static func main() async {
        let typed = VersionSpelling.normalized(Array(CommandLine.arguments.dropFirst()))
        // Watch mode is gone (0.4.0): `rv watch …` and bare `rv guard`
        // say so in one line and change nothing.
        if let gone = WatchModeGone.answer(typed) {
            FileHandle.standardOutput.write(Data(gone.text.utf8))
            exit(gone.code)
        }
        let args = CommandAlias.expanded(typed)
        if args.isEmpty {
            // Piped or from a script, bare `rv` prints the command list:
            // pipes and scripts always get help (Q3). On a terminal a
            // person is at it opens rv term; under an agent or CI it
            // answers "am I safe?" in four lines (C4), as `rv status` does.
            await BareRV.run(
                stdinIsTTY: isatty(STDIN_FILENO) == 1, stdoutIsTTY: isatty(STDOUT_FILENO) == 1,
                environment: ProcessInfo.processInfo.environment)
            return
        }
        // `rv help nosuch` names no page: say so, as `rv nosuch` does,
        // instead of showing the home page and exiting 0.
        if let unknown = HelpDispatch.unknownTopic(
            arguments: args, environment: ProcessInfo.processInfo.environment, stderrIsTTY: isatty(STDERR_FILENO) == 1)
        {
            FileHandle.standardError.write(Data(unknown.utf8))
            exit(ExitStatus.usage.rawValue)
        }
        if HelpDispatch.tryEmit(arguments: args) {
            return
        }
        if let unknown = UnknownCommand.message(
            arguments: args, environment: ProcessInfo.processInfo.environment, stderrIsTTY: isatty(STDERR_FILENO) == 1)
        {
            FileHandle.standardError.write(Data(unknown.utf8))
            exit(ExitStatus.usage.rawValue)
        }
        if HookDispatch.matches(args) {
            await HookDispatch.run(arguments: Array(args.dropFirst()))
            return
        }
        // A new name that fails to parse says so in the words typed
        // (`rv auth login`, not `rv login connect`).
        if let refusal = CommandAlias.parseRefusal(typed: typed, expanded: args) {
            let handle = refusal.code == 0 ? FileHandle.standardOutput : FileHandle.standardError
            if refusal.text.isEmpty == false { handle.write(Data((refusal.text + "\n").utf8)) }
            exit(refusal.code)
        }
        let code = await CLIErrorRender.main(
            args, environment: ProcessInfo.processInfo.environment, stderrIsTTY: isatty(STDERR_FILENO) == 1)
        exit(code)
    }
}
