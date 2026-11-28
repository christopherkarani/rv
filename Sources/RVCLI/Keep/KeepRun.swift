import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme

/// `rv keep [NAME]`: keep the key on the clipboard (or piped on stdin).
/// The hook guard refuses it from an agent (`SelfProtectionGuard`).
struct Keep: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "keep",
        abstract: "Keep the key on your clipboard in rv: rv knows the provider from the key, checks it, wipes the clipboard."
    )

    @Argument(help: "Keep it under this name, replacing the value rv keeps now. Default: the provider's usual name.")
    var name: String?

    func run() async throws {
        let home = try CommandContext.requireHome(command: "keep")
        let environment = CLIProcess.environment()
        let palette = BoxInk.palette(isTerminal: CLIProcess.stdoutIsTTY(), environment: environment)
        let stdinIsTTY = CLIProcess.context?.stdinIsTTY ?? (isatty(STDIN_FILENO) == 1)
        let outcome = KeepRun.run(
            name: name, secrets: .live(home: home), environment: environment,
            interactive: CLIProcess.context.map { $0.stdoutIsTTY == true } ?? KeysTerminal.current().isInteractive(),
            input: stdinIsTTY ? .clipboard(.current(environment: environment)) : .stdin(KeepRun.readStdin),
            checker: .live)
        let text = BoxInk.paint(outcome.text, palette: palette)
        if outcome.code == 0 { CommandContext.writeStdout(text) } else { CommandContext.writeStderr(text) }
        if outcome.code != 0 { throw ExitCode(outcome.code) }
    }
}

/// Stores one kept key the way `rv secrets add NAME` stores a well-known
/// name, after its one live call. Shared by `rv keep` and the commit
/// check's "Keep it instead?" (`LeakKeep`).
enum KeepCore {
    enum Outcome: Sendable, Equatable {
        case kept(KeyCheck?)
        /// The provider turned the key down: nothing was stored.
        case rejected(KeyCheck)
        case failed(String)
    }

    static func keep(
        _ plan: KeepPlan, value: FoundKeyValue, secrets: SecretsEnvironment, checker: KeyChecker, description: String
    ) -> Outcome {
        let probe = plan.recognised?.provider.probe ?? KeyFingerprint.provider(forSecretName: plan.name)?.probe
        let check = probe.map { checker.check($0, value) }
        if case .rejected? = check, let check { return .rejected(check) }
        switch SecretsRun.set(
            name: plan.name, value: value.bytes, definition: plan.definition, agents: [],
            description: plan.replaces ? nil : description, environment: secrets)
        {
        case .success: return .kept(check)
        case .failure(let failure): return .failed(failure.message)
        }
    }
}

/// `rv keep`, as a function of its seams: the owner gate, where the value
/// comes from, the live check and the store. Returns the text and exit code.
enum KeepRun {
    enum Input: Sendable {
        case clipboard(KeepClipboard)
        case stdin(@Sendable () -> Data?)
    }

    struct Outcome: Sendable, Equatable {
        var text: String
        var code: Int32
    }

    static func run(
        name: String?, secrets: SecretsEnvironment, environment: [String: String], interactive: Bool,
        input: Input, checker: KeyChecker
    ) -> Outcome {
        let gate = KeysGate.decide(interactive: interactive, agents: AgentHostMarkers.callingHosts(in: environment))
        if let refusal = KeepScreen.gate(gate) { return Outcome(text: refusal, code: OwnerConfirmation.refusalExitCode) }

        let source: KeepSource
        let value: FoundKeyValue
        switch input {
        case .clipboard(let clipboard):
            source = .clipboard
            switch clipboard.read() {
            case .value(let read): value = read
            case .empty: return Outcome(text: KeepScreen.emptyClipboard, code: 1)
            case .unavailable(let why): return Outcome(text: KeepScreen.noClipboard(why), code: 1)
            }
        case .stdin(let read):
            source = .stdin
            guard let data = read().map(trimmed), data.isEmpty == false else {
                return Outcome(text: KeepScreen.refusal(.notAKey, source: .stdin), code: 1)
            }
            value = FoundKeyValue(bytes: data)
        }

        let kept: SecretsConfiguration
        switch SecretsRun.configuration(secrets) {
        case .failure(let failure): return Outcome(text: "✕ rv keep: \(failure.message)\n", code: 1)
        case .success(let loaded): kept = loaded
        }
        let plan: KeepPlan
        switch KeepPlan.make(value: value, name: name, kept: kept) {
        case .failure(let refusal): return Outcome(text: KeepScreen.refusal(refusal, source: source), code: 1)
        case .success(let made): plan = made
        }
        var text = KeepScreen.heading(plan, source: source)
        switch KeepCore.keep(
            plan, value: value, secrets: secrets, checker: checker, description: "kept by rv keep \(source.phrase)")
        {
        case .rejected(let check):
            return Outcome(text: text + KeepScreen.rejected(plan.recognised, check: check), code: 1)
        case .failed(let reason):
            return Outcome(text: text + KeepScreen.notStored(plan.name, reason: reason), code: 1)
        case .kept(let check):
            var wiped: Bool?
            if case .clipboard(let clipboard) = input { wiped = clipboard.wipe(value) }
            text += KeepScreen.kept(plan, check: check, wiped: wiped)
            return Outcome(text: text, code: 0)
        }
    }

    /// All of stdin, trailing newlines dropped, at most 16 KiB plus one byte.
    @Sendable static func readStdin() -> Data? {
        if let context = CLIProcess.context { return context.stdinText.map { trimmed(Data($0.utf8)) } }
        let data = FileHandle.standardInput.readData(ofLength: SecretValue.maximumBytes + 1)
        return trimmed(data)
    }

    static func trimmed(_ data: Data) -> Data {
        var data = data
        while let last = data.last, last == 10 || last == 13 { data.removeLast() }
        return data
    }
}
